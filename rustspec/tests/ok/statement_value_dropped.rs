struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn make(id: i32) -> D {
    D { id: id }
}

// The value of an expression statement is dropped at its `;`.
fn main() {
    make(1);
    println!("{}", 0);
    D { id: 2 };
    Box::new(D { id: 3 });
    println!("{}", 0);
}
