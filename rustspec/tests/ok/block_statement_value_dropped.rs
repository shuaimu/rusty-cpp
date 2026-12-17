struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// The block's locals die at its end, its value at the statement's `;`.
fn main() {
    {
        let a = D { id: 1 };
        D { id: 2 }
    };
    println!("{}", 0);
}
