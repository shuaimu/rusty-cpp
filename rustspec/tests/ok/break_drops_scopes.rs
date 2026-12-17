struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn main() {
    let outer = D { id: 1 };
    let mut i = 0;
    loop {
        i += 1;
        let a = D { id: 10 + i };
        {
            let b = D { id: 20 + i };
            if i == 2 {
                let c = D { id: 30 };
                break;
            }
            println!("{}", 100);
        }
        println!("{}", 200);
    }
    println!("{}", 300);
}
